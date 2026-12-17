package com.memolight.android.ui

import android.Manifest
import android.content.Intent
import android.net.Uri
import android.provider.Settings
import android.content.pm.PackageManager
import android.graphics.BitmapFactory
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.Card
import androidx.compose.material3.LinearProgressIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.saveable.rememberSaveableStateHolder
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalFocusManager
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.input.PasswordVisualTransformation
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.unit.dp
import androidx.core.content.ContextCompat
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.memolight.android.backup.BackupUiState
import com.memolight.android.backup.BackupViewModel
import com.memolight.android.backup.ConnectionPhase
import com.memolight.android.pairing.PairingScanner
import com.memolight.protocol.PairingChannel
import java.io.IOException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext

@Composable
internal fun PairingPanel(state: BackupUiState, model: BackupViewModel) {
    var creating by rememberSaveable { mutableStateOf(false) }
    var scanning by rememberSaveable { mutableStateOf(false) }
    var manual by rememberSaveable { mutableStateOf(false) }
    var permissionDenied by rememberSaveable { mutableStateOf(false) }
    val hostDraft = rememberSaveableStateHolder()
    val discovering = state.connection == ConnectionPhase.DISCOVERING
    if (!discovering && state.connection != ConnectionPhase.DISCONNECTED) {
        Card(Modifier.fillMaxWidth()) {
            Column(Modifier.padding(18.dp), verticalArrangement = Arrangement.spacedBy(12.dp)) {
                val heading = when {
                    state.connection == ConnectionPhase.STARTING_INVITATION -> "正在创建配对邀请"
                    state.connection == ConnectionPhase.WAITING_FOR_DEVICE ->
                        if (state.invitation?.code == null) "等待附近设备" else "等待扫码"
                    state.connection == ConnectionPhase.CONNECTING -> "正在连接设备"
                    state.verificationCode != null -> "核对校验码"
                    else -> "确认配对"
                }
                Text(heading, style = MaterialTheme.typography.titleLarge)
                if (state.connection != ConnectionPhase.WAITING_FOR_DEVICE || state.invitation?.code != null) {
                    state.channel?.let { channel ->
                        val displayId = state.pendingDisplayId ?: state.invitation?.displayId
                        Text(if (displayId == null) "接入渠道 · ${channel.title}" else "设备 $displayId · ${channel.title}")
                    }
                }
                when (state.connection) {
                    ConnectionPhase.CONNECTING, ConnectionPhase.STARTING_INVITATION -> LinearProgressIndicator(Modifier.fillMaxWidth())
                    ConnectionPhase.WAITING_FOR_DEVICE -> state.invitation?.let { HostInvitationContent(it, state.channel) }
                    ConnectionPhase.CONFIRM -> {
                        state.verificationCode?.let {
                            Text(it, style = MaterialTheme.typography.headlineSmall, fontFamily = FontFamily.Monospace)
                            Text("请在对方设备上核对校验码。两端显示一致后再确认配对。")
                        }
                        Text("两端确认后，都可以选择照片发送。")
                        Button(onClick = model::approve) {
                            Text(if (state.verificationCode != null) "核对一致并确认配对" else "确认配对")
                        }
                    }
                    ConnectionPhase.APPROVING -> {
                        Text("等待另一端确认…")
                        LinearProgressIndicator(Modifier.fillMaxWidth())
                    }
                    else -> Unit
                }
                TextButton(onClick = { model.cancelPairing() }) {
                    Text(if (state.connection == ConnectionPhase.CONNECTING) "取消连接" else "取消配对")
                }
            }
        }
        return
    }

    if (creating) {
        val settings by model.hostSettings.collectAsStateWithLifecycle()
        hostDraft.SaveableStateProvider("host-channel") {
            HostChannelPicker(settings, state.message, model) {
                model.clearPairingDrafts()
                model.clearPairingMessage()
                hostDraft.removeState("host-channel")
                creating = false
            }
        }
        return
    }
    val context = LocalContext.current
    val code = model.manualPairingCode
    val focus = LocalFocusManager.current
    val permit = rememberLauncherForActivityResult(ActivityResultContracts.RequestPermission()) { allowed ->
        scanning = allowed
        permissionDenied = !allowed
        if (!allowed) manual = true
    }
    val cameraAllowed = ContextCompat.checkSelfPermission(context, Manifest.permission.CAMERA) == PackageManager.PERMISSION_GRANTED
    val submit = {
        if (code.isNotBlank()) {
            focus.clearFocus()
            model.connect(code)
        }
    }

    Card(Modifier.fillMaxWidth()) {
        if (!discovering) PairingHero(state) {
            focus.clearFocus()
            if (cameraAllowed) scanning = true else permit.launch(Manifest.permission.CAMERA)
        }
        Column(Modifier.fillMaxWidth().padding(16.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
            state.message?.let { Text(it, color = MaterialTheme.colorScheme.error) }
            NearbyPanel(state, model) {
                TextButton(onClick = {
                    manual = !manual
                    if (!manual) {
                        model.clearPairingDrafts()
                        model.clearPairingMessage()
                    }
                }) { Text(if (manual) "收起配对码" else "使用配对码连接") }
            }
            if (model.canRetryConnection && !manual) {
                BatchActions("重试连接", submit, "换个配对码", {
                    model.clearPairingDrafts()
                    model.clearPairingMessage()
                    manual = true
                })
            }
            if (manual && !discovering) {
                Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                    if (permissionDenied && !cameraAllowed) {
                        Text("请允许相机访问，或粘贴配对码继续连接。")
                        TextButton(onClick = {
                            context.startActivity(Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS,
                                Uri.fromParts("package", context.packageName, null)))
                        }) { Text("打开系统设置") }
                    }
                    OutlinedTextField(
                        value = code,
                        onValueChange = {
                            if (it.length <= 1024 && it != code) {
                                model.editPairingCode(it)
                                if (state.message != null) model.clearPairingMessage()
                            }
                        },
                        modifier = Modifier.fillMaxWidth(),
                        label = { Text("粘贴对方设备的配对码") },
                        visualTransformation = PasswordVisualTransformation(),
                        keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Password, imeAction = ImeAction.Go),
                        keyboardActions = KeyboardActions(onGo = { submit() }),
                        singleLine = true,
                    )
                    BatchActions(if (model.canRetryConnection) "重试连接" else "连接设备", submit, "取消", {
                        focus.clearFocus()
                        model.clearPairingDrafts()
                        model.clearPairingMessage()
                        manual = false
                    }, primaryEnabled = code.isNotBlank())
                }
            }
        }
    }
    if (!discovering) {
        Card(Modifier.fillMaxWidth()) {
            Column(Modifier.padding(18.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                Text("邀请对方", style = MaterialTheme.typography.titleLarge)
                Text("选择接入渠道，让另一台设备扫码、粘贴配对码或查找附近设备。")
                OutlinedButton(onClick = {
                    focus.clearFocus()
                    model.clearPairingDrafts()
                    model.clearPairingMessage()
                    manual = false
                    creating = true
                }) { Text("创建配对邀请") }
            }
        }
    }
    if (scanning && cameraAllowed && !discovering) {
        PairingScanner(
            onResult = {
                if (scanning) {
                    scanning = false
                    manual = false
                    model.connect(it)
                }
            },
            onClose = { scanning = false },
            onManual = {
                scanning = false
                manual = true
            },
        )
    }
}

@Composable
private fun PairingHero(state: BackupUiState, onScan: () -> Unit) {
    val assets = LocalContext.current.assets
    var background by remember(assets) { mutableStateOf<ImageBitmap?>(null) }
    LaunchedEffect(assets) {
        background = withContext(Dispatchers.IO) {
            try { assets.open("Brand/hero.jpg").use { BitmapFactory.decodeStream(it)?.asImageBitmap() } }
            catch (_: IOException) { null }
        }
    }
    Box(Modifier.fillMaxWidth().clip(RoundedCornerShape(18.dp)).background(Color(0xff211536))) {
        background?.let {
            Image(it, contentDescription = null, modifier = Modifier.matchParentSize(), contentScale = ContentScale.Crop)
            Box(Modifier.matchParentSize().background(Brush.horizontalGradient(listOf(Color(0xf5100c23), Color(0x67241a3a)))))
        }
        Column(Modifier.padding(20.dp), verticalArrangement = Arrangement.spacedBy(12.dp)) {
            Text(
                "加入对方",
                style = MaterialTheme.typography.headlineSmall,
                color = Color.White,
            )
            Text(
                if (state.replacingDevice != null) "请核对原设备的新配对码。配对后可在原设备行继续操作。"
                else "扫描或粘贴对方设备生成的配对码，自动识别接入渠道。",
                color = Color.White,
            )
            Button(
                onClick = onScan,
                colors = ButtonDefaults.buttonColors(containerColor = Color.White, contentColor = Color(0xff271947)),
            ) { Text("扫描配对码") }
        }
    }
}

internal val PairingChannel.title: String
    get() = when (this) {
        PairingChannel.LAN -> "局域网"
        PairingChannel.TAILSCALE -> "Tailscale"
        PairingChannel.RELAY -> "公网中继"
        PairingChannel.BLUETOOTH -> "蓝牙"
    }
