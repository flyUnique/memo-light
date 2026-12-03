package com.memolight.windows

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.Button
import androidx.compose.material3.Checkbox
import androidx.compose.material3.FilterChip
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.LinearProgressIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.key
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import com.memolight.protocol.BatchProgress
import com.memolight.protocol.PairingChannel
import com.memolight.protocol.PhotoStage

@OptIn(androidx.compose.foundation.layout.ExperimentalLayoutApi::class)
@Composable
internal fun WorkbenchPage(
    state: WorkspaceState,
    workspace: WindowsWorkspace,
    code: String,
    editCode: (String) -> Unit,
    chooseFolder: () -> Unit,
    choosePhotos: () -> Unit,
    copyInvitation: (String) -> Boolean = ::copyCode,
) {
    Column(
        Modifier.fillMaxSize().verticalScroll(rememberScrollState()).padding(22.dp),
        verticalArrangement = Arrangement.spacedBy(14.dp),
    ) {
        PageTitle("工作台")
        CardBlock {
            Body(if (state.devices.any { it.connected }) "下次配对渠道" else "接入渠道")
            FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                val confirmation = state.pairing?.phase in setOf(PairingPhase.CONFIRMING, PairingPhase.APPROVING)
                for (channel in PairingChannel.entries) FilterChip(
                    selected = state.selectedChannel == channel,
                    onClick = { workspace.setChannel(channel) },
                    enabled = !confirmation && (channel != PairingChannel.BLUETOOTH || state.nearbyAvailable),
                    label = { Text(channel.label) },
                )
            }
            HorizontalDivider(color = MaterialTheme.colorScheme.outlineVariant)
            Body("Windows 接收位置  ${state.settings.folder ?: "尚未选择"}")
        }
        state.incoming?.let { request ->
            CardBlock {
                TaskTitle("确认接收")
                Text("设备 ${request.id} 要发送 ${request.count} 张照片。")
                FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp), verticalArrangement = Arrangement.spacedBy(4.dp)) {
                    if (state.settings.folder == null) {
                        OutlinedButton(chooseFolder, enabled = !state.savingFolder) { Text("选择接收文件夹") }
                    }
                    Button({ workspace.decide(true) }, enabled = state.settings.folder != null && !state.savingFolder) {
                        Text("确认接收")
                    }
                    OutlinedButton({ workspace.decide(false) }) { Text("拒绝本批") }
                }
                state.folderFeedback?.let { Body(it) }
            }
        }
        state.notice?.let { message ->
            CardBlock { Text(message, color = MaterialTheme.colorScheme.onSurface) }
        }
        state.pairing?.let { PairingCard(it, state, workspace, code, editCode, copyInvitation) }
        if (state.devices.isNotEmpty()) {
            CardBlock {
                FlowRow(
                    Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceBetween,
                    verticalArrangement = Arrangement.spacedBy(4.dp),
                ) {
                    Box(Modifier.heightIn(min = 40.dp), contentAlignment = Alignment.CenterStart) { TaskTitle("已配对设备") }
                    OutlinedButton({ workspace.beginPairing() },
                        enabled = state.pairing == null && state.devices.count { it.connected } < 8) { Text("添加设备") }
                }
                for (device in state.devices) key(device.id) {
                    HorizontalDivider(color = MaterialTheme.colorScheme.outlineVariant)
                    DeviceRow(device, state, workspace)
                }
            }
        }
        if (state.devices.any { it.connected }) {
            CardBlock {
                TaskTitle(if (state.selectedCount > 0) "已选 ${state.selectedCount} 张照片" else "选择要备份的照片")
                FlowRow(horizontalArrangement = Arrangement.spacedBy(8.dp), verticalArrangement = Arrangement.spacedBy(4.dp)) {
                    if (state.selectedCount > 0) {
                        Button(workspace::send, enabled = state.canSend) { Text("发送照片") }
                        OutlinedButton(choosePhotos, enabled = state.canChoose) { Text("重新选择") }
                    } else Button(choosePhotos, enabled = state.canChoose) { Text("选择照片") }
                }
            }
        }
    }
}

@OptIn(androidx.compose.foundation.layout.ExperimentalLayoutApi::class)
@Composable
private fun DeviceRow(device: DeviceState, state: WorkspaceState, workspace: WindowsWorkspace) {
    Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
        FlowRow(
            Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceBetween,
            verticalArrangement = Arrangement.spacedBy(6.dp),
        ) {
            Row(verticalAlignment = Alignment.CenterVertically) {
                Checkbox(
                    device.selected, { workspace.toggleDevice(device.id) },
                    modifier = Modifier.semantics { contentDescription = "选择设备 ${device.id} 接收照片" },
                    enabled = device.connected && !device.sending,
                )
                Column {
                    Text("设备 ${device.id} · ${device.channel.label}", fontWeight = FontWeight.SemiBold)
                    Body(device.status)
                }
            }
            if (device.connected) OutlinedButton({ workspace.disconnect(device.id) }) { Text("断开连接") }
            else FlowRow(horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                OutlinedButton({ workspace.beginPairing(device.id) },
                    enabled = state.pairing == null || state.pairing.phase == PairingPhase.ENTRY) { Text("重新配对") }
                TextButton({ workspace.remove(device.id) }, enabled = state.pairing?.replacement != device.id) { Text("移除设备") }
            }
        }
        device.sent?.let { Counts(it, receiving = false, active = device.sending) }
        device.received?.let { Counts(it, receiving = true, active = device.receiving) }
        if (device.connected && device.canRetry) {
            OutlinedButton({ workspace.retry(device.id) }, enabled = state.canRetry(device)) {
                Text("重试这一批")
            }
        }
    }
}

@Composable
private fun Counts(progress: BatchProgress, receiving: Boolean, active: Boolean) {
    Column(verticalArrangement = Arrangement.spacedBy(6.dp)) {
        Body(when {
            receiving && active -> "接收进度"
            receiving -> "接收结果"
            active -> "发送进度"
            else -> "发送结果"
        })
        val stage = when (progress.stage) {
            PhotoStage.PREPARING -> "正在准备原件"
            PhotoStage.CHECKING -> "正在检查已有备份"
            PhotoStage.TRANSFERRING -> if (receiving) "正在接收当前照片" else "正在发送当前照片"
            PhotoStage.FINALIZING -> if (receiving) "正在校验保存" else "等待接收端保存"
            null -> null
        }
        stage?.let { Body(it) }
        if (progress.byteCount > 0) {
            Body("${progress.bytes / 1024} / ${progress.byteCount / 1024} KB")
            LinearProgressIndicator({ (progress.bytes.toDouble() / progress.byteCount).toFloat().coerceIn(0f, 1f) }, Modifier.fillMaxWidth())
        }
        if (progress.total > 0) {
            Body("已处理 ${progress.completed} / ${progress.total}")
            LinearProgressIndicator({ (progress.completed.toFloat() / progress.total).coerceIn(0f, 1f) }, Modifier.fillMaxWidth())
        }
        Body("新增 ${progress.stored} 张 · 已备份 ${progress.skipped} 张 · 失败 ${progress.failed} 张")
    }
}

@Composable
internal fun CardBlock(content: @Composable () -> Unit) {
    Surface(Modifier.fillMaxWidth(), shape = RoundedCornerShape(16.dp), color = MaterialTheme.colorScheme.surface) {
        Column(Modifier.padding(18.dp), verticalArrangement = Arrangement.spacedBy(9.dp)) { content() }
    }
}

@Composable
internal fun PageTitle(value: String) {
    Text(value, style = MaterialTheme.typography.headlineMedium, fontWeight = FontWeight.Bold)
}

@Composable
internal fun TaskTitle(value: String) {
    Text(value, style = MaterialTheme.typography.titleMedium, fontWeight = FontWeight.SemiBold)
}

@Composable
internal fun Body(value: String) {
    Text(value, style = MaterialTheme.typography.bodyMedium, color = MaterialTheme.colorScheme.onSurfaceVariant)
}
