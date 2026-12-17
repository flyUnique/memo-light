package com.memolight.android.ui

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Card
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.input.PasswordVisualTransformation
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.memolight.android.backup.BackupViewModel

@Composable
internal fun SettingsPage(model: BackupViewModel) {
    val settings by model.hostSettings.collectAsStateWithLifecycle()
    val tailnet = model.tailnetDraft
    val relay = model.relayDraft
    Column(
        Modifier.fillMaxSize().imePadding().verticalScroll(rememberScrollState()).padding(horizontal = 20.dp, vertical = 8.dp),
        verticalArrangement = Arrangement.spacedBy(16.dp),
    ) {
        val saved = settings
        if (saved == null) {
            Text("正在读取设置…")
            return@Column
        }
        Card(Modifier.fillMaxWidth()) {
            Column(Modifier.padding(18.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                Text("Tailscale", style = MaterialTheme.typography.titleLarge)
                val changed = tailnet.address != saved.tailnetAddress && !tailnet.saving
                val invalid = changed && !tailnet.valid
                OutlinedTextField(
                    value = tailnet.address,
                    isError = invalid,
                    onValueChange = model::editTailnet,
                    label = { Text("本机 Tailscale 地址") },
                    enabled = !tailnet.saving,
                    singleLine = true,
                    keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Uri),
                    modifier = Modifier.fillMaxWidth(),
                )
                if (invalid) FieldError("请输入本机的 Tailscale IPv4 或 IPv6 地址。")
                BatchActions("保存 Tailscale", model::saveTailnet, "放弃修改", model::discardTailnet, changed && !invalid, changed)
                tailnet.message?.let { Text(it) }
            }
        }
        Card(Modifier.fillMaxWidth()) {
            Column(Modifier.padding(18.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                Text("公网中继", style = MaterialTheme.typography.titleLarge)
                val changed = !relay.saving &&
                    (relay.host != saved.relayHost || relay.port != saved.relayPort.toString() || relay.accessKey.isNotEmpty())
                val invalidHost = changed && relay.normalizedHost == null
                val invalidPort = changed && relay.portNumber == null
                val savedKey = relay.hasSavedKey(saved)
                val invalidKey = changed && !(relay.accessKey.isEmpty() && savedKey) && !relay.keyValid
                OutlinedTextField(
                    value = relay.host,
                    isError = invalidHost,
                    onValueChange = { model.editRelay(host = it) },
                    label = { Text("中继服务器") },
                    enabled = !relay.saving,
                    singleLine = true,
                    keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Uri),
                    modifier = Modifier.fillMaxWidth(),
                )
                if (invalidHost) FieldError("请输入中继服务器的域名或 IP 地址。")
                OutlinedTextField(
                    value = relay.port,
                    isError = invalidPort,
                    onValueChange = { model.editRelay(port = it) },
                    label = { Text("TLS 端口") },
                    enabled = !relay.saving,
                    singleLine = true,
                    keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Number),
                    modifier = Modifier.fillMaxWidth(),
                )
                if (invalidPort) FieldError("请输入 1 到 65535 之间的 TLS 端口。")
                OutlinedTextField(
                    value = relay.accessKey,
                    isError = invalidKey,
                    onValueChange = { model.editRelay(key = it) },
                    label = { Text("中继访问密钥") },
                    supportingText = {
                        Text(when {
                            relay.accessKey.isNotEmpty() && !relay.keyValid -> "请输入 64 位十六进制密钥。"
                            relay.accessKey.isNotEmpty() -> "保存后将使用新密钥。"
                            savedKey -> "此服务器已保存访问密钥。"
                            saved.relayKeySaved -> "已更改服务器或端口，请重新输入中继访问密钥。"
                            else -> "请输入 64 位十六进制密钥。"
                        })
                    },
                    enabled = !relay.saving,
                    singleLine = true,
                    visualTransformation = PasswordVisualTransformation(),
                    keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Password),
                    modifier = Modifier.fillMaxWidth(),
                )
                BatchActions("保存公网中继", model::saveRelay, "放弃修改", model::discardRelay,
                    changed && !invalidHost && !invalidPort && !invalidKey, changed)
                relay.message?.let { Text(it) }
            }
        }
    }
}

@Composable
private fun FieldError(message: String) {
    Text(message, color = MaterialTheme.colorScheme.error, style = MaterialTheme.typography.bodySmall)
}
