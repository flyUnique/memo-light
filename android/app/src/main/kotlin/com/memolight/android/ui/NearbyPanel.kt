package com.memolight.android.ui

import android.content.pm.PackageManager
import android.nfc.FormatException
import android.nfc.NfcAdapter
import androidx.activity.compose.LocalActivity
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ExperimentalLayoutApi
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.material3.Button
import androidx.compose.material3.Card
import androidx.compose.material3.LinearProgressIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.unit.dp
import androidx.core.content.ContextCompat
import androidx.lifecycle.compose.LifecycleResumeEffect
import com.memolight.android.backup.BackupUiState
import com.memolight.android.backup.BackupViewModel
import com.memolight.android.backup.ConnectionPhase
import com.memolight.android.pairing.NearbyNfcTag
import com.memolight.android.pairing.nearbyBluetoothPermissions
import java.io.IOException
import java.util.concurrent.atomic.AtomicBoolean

@OptIn(ExperimentalLayoutApi::class)
@Composable
internal fun NearbyPanel(state: BackupUiState, model: BackupViewModel) {
    val activity = LocalActivity.current
    val context = LocalContext.current
    val adapter = remember(context) { NfcAdapter.getDefaultAdapter(context) }
    var tagAction by rememberSaveable { mutableStateOf<TagAction?>(null) }
    var tagMessage by rememberSaveable { mutableStateOf<String?>(null) }
    val permissions = remember { nearbyBluetoothPermissions() }
    val allowed = { permissions.all { ContextCompat.checkSelfPermission(context, it) == PackageManager.PERMISSION_GRANTED } }
    val permission = rememberLauncherForActivityResult(ActivityResultContracts.RequestMultiplePermissions()) {
        if (allowed()) model.findNearbyDevices() else model.nearbyPermissionDenied()
    }
    val search = {
        tagMessage = null
        if (allowed()) model.findNearbyDevices() else permission.launch(permissions)
    }
    val useTag: (TagAction) -> Unit = { action ->
        tagMessage = when {
            adapter == null || activity == null -> "此设备无法使用 NFC 标签。"
            !adapter.isEnabled -> "请在系统设置中开启 NFC，再试一次。"
            else -> null
        }
        if (tagMessage == null) tagAction = action
    }

    LifecycleResumeEffect(model, activity) {
        onPauseOrDispose { if (activity?.isChangingConfigurations != true) model.stopNearbySearch() }
    }

    val action = tagAction
    if (adapter != null && activity != null && action != null) {
        LifecycleResumeEffect(adapter, action) {
            val handled = AtomicBoolean()
            var resumed = true
            try {
                adapter.enableReaderMode(activity, { tag ->
                    if (handled.compareAndSet(false, true)) {
                        val result = try {
                            if (action == TagAction.READ) NearbyNfcTag.matches(tag) else NearbyNfcTag.write(tag)
                        } catch (_: IOException) { false }
                        catch (_: FormatException) { false }
                        catch (_: SecurityException) { false }
                        catch (_: IllegalStateException) { false }
                        activity.runOnUiThread {
                            if (resumed && tagAction == action) {
                                tagAction = null
                                when {
                                    action == TagAction.READ && result -> search()
                                    action == TagAction.READ -> tagMessage = "未读到光影拾记标签，请核对标签后重试。"
                                    result -> tagMessage = "已写入光影拾记标签。"
                                    else -> tagMessage = "无法写入。请使用可写、无内容的 NDEF 标签。"
                                }
                            }
                        }
                    }
                }, NFC_TECHNOLOGIES, null)
            } catch (_: UnsupportedOperationException) {
                tagAction = null
                tagMessage = "此设备无法使用 NFC 标签。"
            } catch (_: IllegalStateException) {
                tagAction = null
                tagMessage = "无法使用 NFC。请检查系统设置后重试。"
            } catch (_: SecurityException) {
                tagAction = null
                tagMessage = "无法使用 NFC。请检查系统设置后重试。"
            }
            onPauseOrDispose {
                resumed = false
                handled.set(true)
                try { adapter.disableReaderMode(activity) }
                catch (_: UnsupportedOperationException) { /* The device has no reader mode. */ }
                catch (_: IllegalStateException) { /* The activity is no longer active. */ }
                catch (_: SecurityException) { /* The service is unavailable. */ }
            }
        }
    }

    Card(Modifier.fillMaxWidth()) {
        Column(Modifier.padding(16.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
            Text("附近连接", style = MaterialTheme.typography.titleMedium)
            if (state.connection == ConnectionPhase.DISCOVERING) {
                Text("请在对方设备上开启本次邀请的附近配对。")
                if (state.searchingNearby) {
                    Text("正在查找附近设备…")
                    LinearProgressIndicator(Modifier.fillMaxWidth())
                } else if (state.nearbyDevices.isEmpty()) {
                    Text("没有找到附近设备。请检查两端蓝牙和对方设备上的邀请。")
                }
                state.nearbyDevices.forEach { device ->
                    OutlinedButton(onClick = { model.connectNearby(device) }, modifier = Modifier.fillMaxWidth()) {
                        Text("设备 ${device.displayId} · ${device.channel.title}")
                    }
                }
                FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    if (!state.searchingNearby) Button(onClick = search) { Text("重新查找") }
                    TextButton(onClick = model::stopNearbySearch) { Text("取消查找") }
                }
            } else if (action != null) {
                Text(if (action == TagAction.READ) "将手机靠近光影拾记标签。" else "将手机靠近可写、无内容的 NDEF 标签。")
                TextButton(onClick = { tagAction = null }) { Text("取消") }
            } else {
                Text("开启对方设备上的附近配对后，用蓝牙查找。读取 NFC 标签只会启动查找。")
                OutlinedButton(onClick = search) { Text("查找附近设备") }
                FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    TextButton(onClick = { useTag(TagAction.READ) }) { Text("读取 NFC 标签") }
                    TextButton(onClick = { useTag(TagAction.WRITE) }) { Text("写入 NFC 标签") }
                }
            }
            tagMessage?.let { Text(it) }
        }
    }
}

private enum class TagAction { READ, WRITE }
private const val NFC_TECHNOLOGIES = NfcAdapter.FLAG_READER_NFC_A or NfcAdapter.FLAG_READER_NFC_B or
    NfcAdapter.FLAG_READER_NFC_F or NfcAdapter.FLAG_READER_NFC_V
