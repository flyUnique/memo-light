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
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material3.Button
import androidx.compose.material3.Card
import androidx.compose.material3.FilterChip
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.input.PasswordVisualTransformation
import androidx.compose.ui.unit.dp
import androidx.core.content.ContextCompat
import com.google.zxing.BarcodeFormat
import com.google.zxing.qrcode.QRCodeWriter
import com.memolight.android.backup.BackupViewModel
import com.memolight.android.pairing.AndroidInvitationHost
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
    settings: PairingHostSettings,
    model: BackupViewModel,
    onClose: () -> Unit,
) {
    val context = LocalContext.current
    var channel by rememberSaveable { mutableStateOf(PairingChannel.LAN) }
    var address by rememberSaveable { mutableStateOf(settings.tailnetAddress) }
    var relayHost by rememberSaveable { mutableStateOf(settings.relayHost) }
    var relayPort by rememberSaveable { mutableStateOf(settings.relayPort.toString()) }
    var relayKey by remember { mutableStateOf("") }
    val port = relayPort.toIntOrNull()?.takeIf { it in 1..65535 }
    val savedRelayKey = settings.hasRelayKey(relayHost, port)
    val permissions = remember { nearbyHostPermissions() }
    val allowed = { permissions.all { ContextCompat.checkSelfPermission(context, it) == PackageManager.PERMISSION_GRANTED } }
    var pending by remember { mutableStateOf<HostRequest?>(null) }
    val permission = rememberLauncherForActivityResult(ActivityResultContracts.RequestMultiplePermissions()) {
        val request = pending
        pending = null
        if (request != null) {
            if (allowed()) model.publishInvitation(request) else model.hostingPermissionDenied()
        }
    }
    fun publish(request: HostRequest) {
        if (!request.publishesBluetooth || allowed()) model.publishInvitation(request)
        else {
            pending = request
            permission.launch(permissions)
        }
    }

    Card(Modifier.fillMaxWidth()) {
        Column(Modifier.padding(16.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
            Text("创建配对邀请", style = MaterialTheme.typography.titleLarge)
            FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                PairingChannel.entries.forEach { option ->
                    FilterChip(selected = channel == option, onClick = { channel = option }, label = { Text(option.title) })
                }
            }
            when (channel) {
                PairingChannel.LAN -> Text("将两台设备接入同一网络，也可以使用本地热点。")
                PairingChannel.BLUETOOTH -> Text("请在对方设备上查找附近设备。")
                PairingChannel.TAILSCALE -> OutlinedTextField(
                    value = address,
                    onValueChange = { if (it.length <= 64) address = it },
                    label = { Text("本机 Tailscale 地址") },
                    singleLine = true,
                    keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Uri),
                    modifier = Modifier.fillMaxWidth(),
                )
                PairingChannel.RELAY -> {
                    OutlinedTextField(
                        value = relayHost,
                        onValueChange = { if (it.length <= 253) relayHost = it },
                        label = { Text("中继服务器") },
                        singleLine = true,
                        keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Uri),
                        modifier = Modifier.fillMaxWidth(),
                    )
                    OutlinedTextField(
                        value = relayPort,
                        onValueChange = { if (it.length <= 5 && it.all(Char::isDigit)) relayPort = it },
                        label = { Text("端口") },
                        singleLine = true,
                        keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Number),
                        modifier = Modifier.fillMaxWidth(),
                    )
                    OutlinedTextField(
                        value = relayKey,
                        onValueChange = { if (it.length <= 64) relayKey = it },
                        label = { Text("中继访问密钥") },
                        supportingText = { Text(if (savedRelayKey) "此服务器已保存访问密钥。" else "请输入 64 位十六进制密钥。") },
                        singleLine = true,
                        visualTransformation = PasswordVisualTransformation(),
                        keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Password),
                        modifier = Modifier.fillMaxWidth(),
                    )
                }
            }
            val canPublish = when (channel) {
                PairingChannel.TAILSCALE -> address.isNotBlank()
                PairingChannel.RELAY -> relayHost.isNotBlank() && port != null &&
                    (AndroidInvitationHost.RELAY_KEY.matches(relayKey) || (relayKey.isEmpty() && savedRelayKey))
                else -> true
            }
            FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                Button(enabled = canPublish, onClick = {
                    val request = when (channel) {
                        PairingChannel.TAILSCALE -> HostRequest(channel, tailnetAddress = address)
                        PairingChannel.RELAY -> HostRequest(channel, relayHost = relayHost, relayPort = port ?: 443, relayKey = relayKey)
                        else -> HostRequest(channel)
                    }
                    publish(request)
                    if (channel == PairingChannel.RELAY) relayKey = ""
                }) { Text(if (channel == PairingChannel.BLUETOOTH) "开始蓝牙配对" else "生成配对码") }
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
        Text("在另一台设备上查找附近设备，然后在两端核对校验码。")
        return
    }
    val context = LocalContext.current
    var image by remember(invitation) { mutableStateOf<ImageBitmap?>(null) }
    var copied by remember(invitation) { mutableStateOf(false) }
    LaunchedEffect(invitation) { image = withContext(Dispatchers.Default) { pairingQr(code) } }
    LaunchedEffect(copied) {
        if (copied) {
            delay(2500)
            copied = false
        }
    }
    Text("在另一台设备上扫描或粘贴配对码，然后在两端确认配对。")
    image?.let { Image(it, contentDescription = "本次邀请的二维码", modifier = Modifier.sizeIn(maxWidth = 240.dp, maxHeight = 240.dp)) }
    TextButton(onClick = {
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
