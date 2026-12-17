package com.memolight.desktop

import com.memolight.protocol.BATCH_REVIEW_TIMEOUT_MS
import com.memolight.protocol.BatchProgress
import com.memolight.protocol.BatchOutcome
import com.memolight.protocol.NearbyOffer
import com.memolight.protocol.PairingChannel
import com.memolight.desktop.storage.LibraryPhoto
import com.memolight.desktop.storage.SavedSettings
import java.time.Instant

internal enum class Page(val title: String) {
    WORKBENCH("工作台"), LIBRARY("备份库"), SETTINGS("设置"), GUIDE("使用指南")
}

internal val PairingChannel.label: String
    get() = when (this) {
        PairingChannel.LAN -> "局域网"
        PairingChannel.TAILSCALE -> "Tailscale"
        PairingChannel.RELAY -> "公网中继"
        PairingChannel.BLUETOOTH -> "蓝牙"
    }

internal enum class PairingPhase { ENTRY, STARTING, WAITING, DISCOVERING, CONFIRMING, APPROVING }

// Keep the draft in memory without exposing its contents in state diagnostics.
internal class PairingInput(val text: String, val retry: Boolean = false)

internal data class PairingState(
    val phase: PairingPhase = PairingPhase.ENTRY,
    val channel: PairingChannel = PairingChannel.LAN,
    val replacement: Int? = null,
    val input: PairingInput? = null,
    val joining: Boolean = false,
    val code: String? = null,
    val miniProgramCode: String? = null,
    val expiresAt: Instant? = null,
    val verification: String? = null,
    val displayId: String? = null,
    val offers: List<NearbyOffer> = emptyList(),
    val feedback: String? = null,
    val webFingerprint: String? = null,
)

internal enum class DevicePhase(val title: String) {
    CONNECTED("已连接"),
    QUEUED("等待发送"),
    OFFERING("等待接收端确认"),
    SENDING("正在发送照片"),
    RECEIVING("正在接收照片"),
    DECLINED("本批已拒绝 · 连接保留"),
    TIMED_OUT("未在规定时间内确认，本次连接已结束。请重新配对。"),
    INTERRUPTED("传输已中断，请重新配对。"),
    DISCONNECTED("连接已断开"),
}

internal data class DeviceState(
    val id: Int,
    val channel: PairingChannel,
    val selected: Boolean = true,
    val phase: DevicePhase = DevicePhase.CONNECTED,
    val sent: BatchProgress? = null,
    val received: BatchProgress? = null,
    val displayId: String = id.toString(),
    val lastSelection: DesktopSelection? = null,
    val sentTo: String? = null,
    val receivedFrom: String? = null,
    val sendAttempt: Long = 0,
    val sendInterrupted: Boolean = false,
    val receiveInterrupted: Boolean = false,
    val sendNotice: String? = null,
    val declined: Boolean = false,
    val browser: Boolean = false,
    val sentToBrowser: Boolean = false,
) {
    val connected: Boolean get() = phase != DevicePhase.TIMED_OUT && phase != DevicePhase.DISCONNECTED && phase != DevicePhase.INTERRUPTED
    val waiting: Boolean get() = phase == DevicePhase.QUEUED || phase == DevicePhase.OFFERING
    val sending: Boolean get() = waiting || phase == DevicePhase.SENDING
    val receiving: Boolean get() = phase == DevicePhase.RECEIVING
    val label: String get() = "设备 $displayId · ${channel.label}" + if (browser) " · 网页" else ""
    val sendOutcome: String? get() = when {
        sendNotice != null || sent == null -> sendNotice
        sendInterrupted && sent.remaining == 0 ->
            if (sentToBrowser) "发送中断 · 批次完成状态未确认" else "未收到本批最终确认"
        sentToBrowser -> when (sent.classification) {
            BatchOutcome.INCOMPLETE -> "发送中断 · 还有 ${sent.remaining} 张未确认"
            BatchOutcome.FAILED, BatchOutcome.PARTIAL -> "网页收到 ${sent.stored + sent.skipped} 张，${sent.failed} 张失败"
            BatchOutcome.DUPLICATE, BatchOutcome.COMPLETED -> "网页已接收"
        }
        else -> sent.outcome
    }
    val repeat: Boolean get() = !sending && !sendInterrupted && sendNotice == null &&
        sent?.let { it.remaining == 0 && it.failed == 0 } == true
    val needsRecovery: Boolean get() = !connected && (
        phase == DevicePhase.TIMED_OUT || sendInterrupted || receiveInterrupted ||
            sent?.let { it.remaining > 0 || it.failed > 0 } == true || (received?.remaining ?: 0) > 0
    )

    fun withSendProgress(attempt: Long, progress: BatchProgress): DeviceState {
        val current = sent ?: return this
        if (attempt != sendAttempt || progress.total != current.total || progress.completed < current.completed) return this
        if (sending) return copy(sent = progress, phase = DevicePhase.SENDING)
        // During cancellation the protocol may still report receipts it already validated.
        if (sendInterrupted && progress.completed > current.completed) {
            return copy(sent = progress.copy(stage = null, bytes = 0, byteCount = 0))
        }
        return this
    }
}

internal val BatchProgress.remaining: Int get() = total - completed

internal val BatchProgress.outcome: String
    get() = when (classification) {
        BatchOutcome.INCOMPLETE -> "备份中断 · 还有 $remaining 张未确认"
        BatchOutcome.FAILED -> "本批照片备份失败 · 0 张成功"
        BatchOutcome.PARTIAL -> "部分照片备份失败 · ${stored + skipped} 张成功"
        BatchOutcome.DUPLICATE -> "$total 张均已备份"
        BatchOutcome.COMPLETED -> "备份完成"
    }

internal class SendReview(val selection: DesktopSelection, val targets: List<DeviceState>, val retry: Boolean)

internal class Incoming(val id: Int, val count: Int, private val start: Long = System.nanoTime()) {
    fun secondsLeft(now: Long = System.nanoTime()): Long {
        val remaining = BATCH_REVIEW_TIMEOUT_MS * 1_000_000L - (now - start)
        return (remaining.coerceAtLeast(0) + 999_999_999L) / 1_000_000_000L
    }
}

internal data class WorkspaceState(
    val page: Page = Page.WORKBENCH,
    val selectedChannel: PairingChannel = PairingChannel.LAN,
    val pairing: PairingState? = PairingState(),
    val devices: List<DeviceState> = emptyList(),
    val selection: DesktopSelection? = null,
    val preparingSelection: Boolean = false,
    val selectionFeedback: String? = null,
    val incoming: Incoming? = null,
    val viewedRequest: Incoming? = null,
    val review: SendReview? = null,
    val expiredRequest: Int? = null,
    val settings: SavedSettings = SavedSettings(),
    val settingsLoaded: Boolean = false,
    val savingTailnet: Boolean = false,
    val savingRelay: Boolean = false,
    val savingFolder: Boolean = false,
    val folderUnavailable: Boolean = false,
    val checkingFolder: Boolean = false,
    val tailnetFeedback: String? = null,
    val relayFeedback: String? = null,
    val folderFeedback: String? = null,
    val photos: List<LibraryPhoto> = emptyList(),
    val libraryLoading: Boolean = false,
    val libraryFeedback: String? = null,
    val notice: String? = null,
    val nearbyAvailable: Boolean = false,
    val nfcAvailable: Boolean = false,
    val nfcBusy: Boolean = false,
    val nfcWriting: Boolean = false,
    val nfcFeedback: String? = null,
) {
    val atCapacity: Boolean get() = devices.count(DeviceState::connected) >= 8
    val canStartPairing: Boolean get() = !atCapacity && incoming == null
    val canAdd: Boolean get() = canStartPairing && pairing == null
    val canReconnect: Boolean get() = canStartPairing && (pairing == null || pairing.phase == PairingPhase.ENTRY)
    val canChoose: Boolean get() = !preparingSelection && devices.any(::idle)
    val selected: List<DeviceState> get() = devices.filter { it.connected && it.selected }
    val blocked: List<DeviceState> get() = selected.filterNot(::idle)
    val canSend: Boolean get() = !preparingSelection && selection != null && selected.isNotEmpty() && blocked.isEmpty()

    private fun idle(device: DeviceState): Boolean =
        device.connected && !device.sending && !device.receiving && incoming?.id != device.id

    fun canRetry(device: DeviceState): Boolean = device.lastSelection != null && idle(device) && (!device.repeat || device.selected)

    fun shortId(device: DeviceState): String =
        if (devices.any { it.id != device.id && it.displayId == device.displayId }) "${device.displayId}（${device.id}）"
        else device.displayId

    fun label(id: Int): String = devices.firstOrNull { it.id == id }?.let {
        "设备 ${shortId(it)} · ${it.channel.label}" + if (it.browser) " · 网页" else ""
    } ?: "设备 $id"

    fun disconnected(id: Int, timedOut: Boolean): WorkspaceState {
        val updated = devices.map {
            if (it.id != id) it else it.copy(selected = false,
                sendInterrupted = it.sendInterrupted || it.sending,
                receiveInterrupted = it.receiveInterrupted || it.receiving,
                phase = when {
                    timedOut -> DevicePhase.TIMED_OUT
                    it.sending || it.receiving -> DevicePhase.INTERRUPTED
                    else -> DevicePhase.DISCONNECTED
                },
                sent = it.sent?.copy(stage = null, bytes = 0, byteCount = 0),
                received = it.received?.copy(stage = null, bytes = 0, byteCount = 0))
        }
        val entry = if (pairing == null && updated.none(DeviceState::connected)) {
            PairingState(replacement = updated.singleOrNull(DeviceState::needsRecovery)?.id)
        } else pairing
        return copy(devices = updated, pairing = entry, incoming = incoming?.takeUnless { it.id == id },
            viewedRequest = viewedRequest?.takeUnless { it.id == id },
            expiredRequest = if (timedOut) id else expiredRequest)
    }
}
