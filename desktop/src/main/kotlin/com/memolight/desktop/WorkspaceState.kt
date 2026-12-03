package com.memolight.desktop

import com.memolight.protocol.BatchProgress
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

internal data class PairingState(
    val phase: PairingPhase = PairingPhase.ENTRY,
    val channel: PairingChannel = PairingChannel.LAN,
    val replacement: Int? = null,
    val code: String? = null,
    val expiresAt: Instant? = null,
    val verification: String? = null,
    val nearbyId: String? = null,
    val offers: List<NearbyOffer> = emptyList(),
    val feedback: String? = null,
)

internal data class DeviceState(
    val id: Int,
    val channel: PairingChannel,
    val connected: Boolean = true,
    val selected: Boolean = true,
    val sending: Boolean = false,
    val receiving: Boolean = false,
    val status: String = "已连接",
    val sent: BatchProgress? = null,
    val received: BatchProgress? = null,
    val canRetry: Boolean = false,
)

internal data class Incoming(val id: Int, val count: Int)

internal data class WorkspaceState(
    val page: Page = Page.WORKBENCH,
    val selectedChannel: PairingChannel = PairingChannel.LAN,
    val pairing: PairingState? = PairingState(),
    val devices: List<DeviceState> = emptyList(),
    val selectedCount: Int = 0,
    val incoming: Incoming? = null,
    val settings: SavedSettings = SavedSettings(),
    val settingsLoaded: Boolean = false,
    val savingTailnet: Boolean = false,
    val savingRelay: Boolean = false,
    val savingFolder: Boolean = false,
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
) {
    val canChoose: Boolean get() = devices.any { it.connected } && devices.none { it.sending }
    val sendTargets: List<Int>
        get() = devices.filter {
            it.connected && it.selected && !it.sending && !it.receiving && incoming?.id != it.id
        }.map(DeviceState::id)
    val canSend: Boolean get() = canChoose && selectedCount > 0 && sendTargets.isNotEmpty()

    fun canRetry(device: DeviceState): Boolean =
        selectedCount > 0 && device.connected && !device.sending && !device.receiving &&
            device.canRetry && incoming?.id != device.id
}
