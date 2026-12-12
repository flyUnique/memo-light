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
                OutlinedTextField(
                    value = tailnet.address,
                    onValueChange = model::editTailnet,
                    label = { Text("本机 Tailscale 地址") },
                    enabled = !tailnet.saving,
                    singleLine = true,
                    keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Uri),
                    modifier = Modifier.fillMaxWidth(),
                )
                val changed = tailnet.address != saved.tailnetAddress && !tailnet.saving
                BatchActions("保存 Tailscale", model::saveTailnet, "放弃修改", model::discardTailnet, changed, changed)
                tailnet.message?.let { Text(it) }
            }
        }
        Card(Modifier.fillMaxWidth()) {
            Column(Modifier.padding(18.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                Text("公网中继", style = MaterialTheme.typography.titleLarge)
                OutlinedTextField(
                    value = relay.host,
                    onValueChange = { model.editRelay(host = it) },
                    label = { Text("中继服务器") },
                    enabled = !relay.saving,
                    singleLine = true,
                    keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Uri),
                    modifier = Modifier.fillMaxWidth(),
                )
                OutlinedTextField(
                    value = relay.port,
                    onValueChange = { model.editRelay(port = it) },
                    label = { Text("TLS 端口") },
                    enabled = !relay.saving,
                    singleLine = true,
                    keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Number),
                    modifier = Modifier.fillMaxWidth(),
                )
                val savedKey = saved.hasRelayKey(relay.host, relay.portNumber)
                OutlinedTextField(
                    value = relay.accessKey,
                    onValueChange = { model.editRelay(key = it) },
                    label = { Text("中继访问密钥") },
                    supportingText = {
                        Text(when {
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
                val changed = !relay.saving &&
                    (relay.host != saved.relayHost || relay.port != saved.relayPort.toString() || relay.accessKey.isNotEmpty())
                BatchActions("保存公网中继", model::saveRelay, "放弃修改", model::discardRelay, changed, changed)
                relay.message?.let { Text(it) }
            }
        }
    }
}
