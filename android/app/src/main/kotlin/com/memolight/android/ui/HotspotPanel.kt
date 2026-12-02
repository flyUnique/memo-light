package com.memolight.android.ui

import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.provider.Settings
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.material3.Card
import androidx.compose.material3.LinearProgressIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.unit.dp
import androidx.core.content.ContextCompat
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.memolight.android.backup.BackupViewModel
import com.memolight.android.pairing.HotspotState
import com.memolight.android.pairing.hotspotPermissions

@Composable
internal fun HotspotPanel(model: BackupViewModel) {
    val state by model.hotspotState.collectAsStateWithLifecycle()
    val context = LocalContext.current
    val permissions = hotspotPermissions(Build.VERSION.SDK_INT)
    var denied by rememberSaveable { mutableStateOf(false) }
    val request = rememberLauncherForActivityResult(ActivityResultContracts.RequestMultiplePermissions()) { result ->
        denied = result[permissions.required] != true
        if (!denied) model.startHotspot()
    }

    Card(Modifier.fillMaxWidth()) {
        Column(Modifier.padding(16.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
            Text("本地热点", style = MaterialTheme.typography.titleMedium)
            when (val status = state) {
                HotspotState.Starting -> {
                    Text("正在开启本地热点…")
                    LinearProgressIndicator(Modifier.fillMaxWidth())
                    TextButton(onClick = model::stopHotspot) { Text("取消开启") }
                }
                HotspotState.Stopping -> {
                    Text("正在关闭本地热点…")
                    LinearProgressIndicator(Modifier.fillMaxWidth())
                }
                is HotspotState.Active -> {
                    Text("网络名称　${status.name}")
                    Text("网络密码　${status.password}")
                    Text("让对方设备加入此 Wi-Fi，然后任选一台设备通过「局域网」发起配对。")
                    TextButton(onClick = model::stopHotspot) { Text("关闭本地热点") }
                }
                HotspotState.Off, is HotspotState.Unavailable -> {
                    Text("没有可用的 Wi-Fi 时，可让对方设备加入本机热点后备份。")
                    if (status is HotspotState.Unavailable) {
                        Text(status.reason.message, color = MaterialTheme.colorScheme.error)
                    }
                    if (denied) {
                        Text("请在系统设置中允许光影拾记使用开启热点所需的权限。")
                        TextButton(onClick = {
                            context.startActivity(
                                Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, Uri.fromParts("package", context.packageName, null)),
                            )
                        }) { Text("打开系统设置") }
                    }
                    OutlinedButton(onClick = {
                        denied = false
                        if (ContextCompat.checkSelfPermission(context, permissions.required) == PackageManager.PERMISSION_GRANTED) {
                            model.startHotspot()
                        } else {
                            request.launch(permissions.request.toTypedArray())
                        }
                    }) { Text("开启本地热点") }
                }
            }
        }
    }
}

private val HotspotState.Reason.message: String
    get() = when (this) {
        HotspotState.Reason.NOT_AVAILABLE -> "无法开启本地热点。请检查 Wi-Fi 是否可用后重试。"
        HotspotState.Reason.CONFLICT -> "请关闭系统热点或其他 Wi-Fi 共享后重试。"
        HotspotState.Reason.RESTRICTED -> "系统限制了热点使用。请使用两台设备都能加入的 Wi-Fi。"
        HotspotState.Reason.PERMISSION -> "请检查附近设备权限。旧版 Android 还需要允许定位并打开定位服务。"
        HotspotState.Reason.STOPPED -> "本地热点已关闭，可以重新开启。"
    }
