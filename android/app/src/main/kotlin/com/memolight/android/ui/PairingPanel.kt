package com.memolight.android.ui

import android.Manifest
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
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.input.PasswordVisualTransformation
import androidx.compose.ui.unit.dp
import androidx.core.content.ContextCompat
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
    if (state.connection != ConnectionPhase.DISCONNECTED) {
        Card(Modifier.fillMaxWidth()) {
            Column(Modifier.padding(18.dp), verticalArrangement = Arrangement.spacedBy(12.dp)) {
                val heading = if (state.connection == ConnectionPhase.CONNECTING) "正在连接 Mac" else "确认配对"
                Text(heading, style = MaterialTheme.typography.titleLarge)
                state.channel?.let { Text("接入渠道 · ${it.title}") }
                when (state.connection) {
                    ConnectionPhase.CONNECTING -> LinearProgressIndicator(Modifier.fillMaxWidth())
                    ConnectionPhase.CONFIRM -> {
                        Text("两端确认后，都可以选择照片发送。")
                        Button(onClick = model::approve) { Text("确认配对") }
                    }
                    ConnectionPhase.APPROVING -> {
                        Text("等待另一端确认…")
                        LinearProgressIndicator(Modifier.fillMaxWidth())
                    }
                    else -> Unit
                }
                TextButton(onClick = { model.disconnect() }) { Text("取消连接") }
            }
        }
        return
    }

    val context = LocalContext.current
    var scanning by rememberSaveable { mutableStateOf(false) }
    var manual by rememberSaveable { mutableStateOf(false) }
    var permissionDenied by rememberSaveable { mutableStateOf(false) }
    var code by remember { mutableStateOf("") }
    val permit = rememberLauncherForActivityResult(ActivityResultContracts.RequestPermission()) { allowed ->
        scanning = allowed
        permissionDenied = !allowed
        if (!allowed) manual = true
    }
    val cameraAllowed = ContextCompat.checkSelfPermission(context, Manifest.permission.CAMERA) == PackageManager.PERMISSION_GRANTED
    val submit = {
        if (code.isNotBlank()) {
            model.connect(code)
            code = ""
        }
    }

    PairingHero(reconnecting = state.selectionCount > 0) {
        if (cameraAllowed) scanning = true else permit.launch(Manifest.permission.CAMERA)
    }
    if (scanning && cameraAllowed) {
        PairingScanner(
            onResult = {
                scanning = false
                code = ""
                model.connect(it)
            },
            onClose = { scanning = false },
            onManual = {
                scanning = false
                manual = true
            },
        )
    }
    Card(Modifier.fillMaxWidth()) {
        Column(Modifier.padding(12.dp), verticalArrangement = Arrangement.spacedBy(6.dp)) {
            TextButton(onClick = { manual = !manual }) { Text("使用配对码连接") }
            if (manual) {
                if (permissionDenied) Text("请允许相机访问，或粘贴配对码继续连接。")
                OutlinedTextField(
                    value = code,
                    onValueChange = { if (it.length <= 1024) code = it },
                    modifier = Modifier.fillMaxWidth(),
                    label = { Text("在此粘贴 Mac 上的配对码") },
                    visualTransformation = PasswordVisualTransformation(),
                    keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Password, imeAction = ImeAction.Go),
                    keyboardActions = KeyboardActions(onGo = { submit() }),
                    singleLine = true,
                )
                Button(enabled = code.isNotBlank(), onClick = submit) { Text("连接 Mac") }
            }
        }
    }
}

@Composable
private fun PairingHero(reconnecting: Boolean, onScan: () -> Unit) {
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
                if (reconnecting) "重新连接 Mac" else "连接你的 Mac",
                style = MaterialTheme.typography.headlineSmall,
                color = Color.White,
            )
            Text(
                if (reconnecting) "扫描或粘贴 Mac 上的新配对码，继续备份已选照片。"
                else "扫描或粘贴 Mac 生成的配对码，自动识别接入渠道。",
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
    }
